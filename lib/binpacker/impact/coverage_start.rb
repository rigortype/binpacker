# frozen_string_literal: true

# Required into the rspec child through RUBYOPT (-r) so Coverage is running before .rspec's requires, the spec
# helper and any project code load. Does nothing unless BINPACKER_IMPACT_OUT is set.
#
# Once started it removes its own -r from RUBYOPT and the sidecar variable from ENV, so a subprocess a test
# spawns neither records nor overwrites the sidecar.
if ENV["BINPACKER_IMPACT_OUT"] && !(defined?(Binpacker::Impact::SIDECAR_PATH))
  require "coverage"

  module Binpacker
    module Impact
      SIDECAR_PATH = ENV.delete("BINPACKER_IMPACT_OUT")
      ROOT = Dir.pwd
    end
  end

  self_path = File.expand_path(__FILE__)
  rubyopt = ENV["RUBYOPT"].to_s.split.reject do |token|
    token.start_with?("-r") && File.expand_path(token[2..]) == self_path
  end
  rubyopt.empty? ? ENV.delete("RUBYOPT") : ENV["RUBYOPT"] = rubyopt.join(" ")

  Coverage.start(methods: true) unless Coverage.running?
end
