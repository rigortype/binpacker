# frozen_string_literal: true

require "json"

module Binpacker
  # Applies ImpactSelection to past commit ranges and prices the result with the timing weights: what
  # change-based selection would have saved. Changes nothing and runs no Tests.
  class ImpactReplay
    Row = Struct.new(:range, :changed, :selected, :skipped, :full_run, :reasons, :skipped_weight, :total_weight,
                     :classification, keyword_init: true) do
      def saved_percent
        full_run || total_weight <= 0 ? 0.0 : skipped_weight / total_weight * 100
      end
    end

    # +weights+ is {test key => seconds}, as Timing#load_with_fallback returns.
    def initialize(selection:, weights:)
      @selection = selection
      @weights = weights
    end

    def self.parse_range(spec)
      base, head, extra = spec.split("..", -1)
      if base.to_s.empty? || head.to_s.empty? || extra || spec.include?("...")
        raise ImpactError, "invalid range #{spec.inspect}: expected BASE..HEAD"
      end

      [base, head]
    end

    def self.read_ranges_file(path)
      File.readlines(path, chomp: true).filter_map do |line|
        stripped = line.sub(/(?:\A|\s)#.*\z/, "").strip
        stripped unless stripped.empty?
      end
    rescue SystemCallError => e
      raise ImpactError, "cannot read ranges file #{path}: #{e.message}"
    end

    def call(ranges)
      rows = ranges.map { |range| replay_one(range) }
      [rows, summarize(rows)]
    end

    def self.format_row(row)
      line = format("%<range>s  changed=%<changed>d  selected=%<sel>d/%<total>d  " \
                    "skipped_weight=%<sw>.1fs/%<tw>.1fs (%<pct>.1f%%)",
                    range: row.range, changed: row.changed.size, sel: row.selected.size,
                    total: row.selected.size + row.skipped.size, sw: row.skipped_weight, tw: row.total_weight,
                    pct: row.saved_percent)
      row.full_run ? "#{line}  [FULL: #{row.reasons.join('; ')}]" : line
    end

    def self.format_summary(summary)
      lines = [format("ranges=%<n>d  full_runs=%<f>d (%<p>.1f%%)", n: summary["ranges"], f: summary["full_runs"],
                                                                   p: summary["full_run_share"] * 100)]
      summary["full_run_reasons"].each { |kind, count| lines << "  #{kind}: #{count}" }
      saving = summary["saving_percent"]
      lines << format("saving over all ranges (%%): min=%<min>.1f p25=%<p25>.1f median=%<median>.1f " \
                      "p75=%<p75>.1f max=%<max>.1f mean=%<mean>.1f",
                      min: saving["min"], p25: saving["p25"], median: saving["median"], p75: saving["p75"],
                      max: saving["max"], mean: saving["mean"])
      lines
    end

    def self.to_h(rows, summary)
      { "ranges" => rows.map { |row| row_to_h(row) }, "summary" => summary }
    end

    def self.row_to_h(row)
      {
        "range" => row.range, "changed" => row.changed, "full_run" => row.full_run, "reasons" => row.reasons,
        "selected" => row.selected, "skipped" => row.skipped, "total_weight" => row.total_weight,
        "skipped_weight" => row.skipped_weight, "saved_percent" => row.saved_percent,
        "classification" => row.classification
      }
    end

    private

    def replay_one(range)
      base, head = self.class.parse_range(range)
      result = @selection.select(base: base, head: head)
      skipped_weight = result.skipped.sum { |key| @weights.fetch(key, 0.0) }
      total_weight = (result.selected + result.skipped).sum { |key| @weights.fetch(key, 0.0) }
      Row.new(
        range: range, changed: result.changed, selected: result.selected, skipped: result.skipped,
        full_run: result.full_run, reasons: result.reasons, skipped_weight: skipped_weight,
        total_weight: total_weight, classification: result.classification
      )
    end

    def summarize(rows)
      savings = rows.map(&:saved_percent).sort
      full = rows.select(&:full_run)
      kinds = Hash.new(0)
      full.each { |row| row.reasons.map { |reason| reason.split(":", 2).first }.uniq.each { |kind| kinds[kind] += 1 } }
      {
        "ranges" => rows.size, "full_runs" => full.size,
        "full_run_share" => rows.empty? ? 0.0 : full.size.fdiv(rows.size),
        "full_run_reasons" => kinds.sort_by { |kind, count| [-count, kind] }.to_h,
        "saving_percent" => {
          "min" => savings.first.to_f, "p25" => percentile(savings, 0.25), "median" => percentile(savings, 0.5),
          "p75" => percentile(savings, 0.75), "max" => savings.last.to_f,
          "mean" => savings.empty? ? 0.0 : savings.sum / savings.size
        }
      }
    end

    # Linear interpolation between the closest ranks of an ascending list.
    def percentile(sorted, fraction)
      return 0.0 if sorted.empty?

      position = (sorted.size - 1) * fraction
      lower = position.floor
      upper = position.ceil
      sorted[lower] + (sorted[upper] - sorted[lower]) * (position - lower)
    end
  end
end
