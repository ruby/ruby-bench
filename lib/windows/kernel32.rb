# frozen_string_literal: true

module Windows
  # kernel32 functions for the runner on Windows. Only the runner loads fiddle, never a benchmark process.
  module Kernel32
    class << self
      def function(name, args, ret)
        @kernel32 ||= Fiddle.dlopen("kernel32")
        Fiddle::Function.new(@kernel32[name], args, ret)
      end

      def load_fiddle
        require 'fiddle'
      rescue LoadError
        # fiddle is a bundled gem since Ruby 4.0, which Bundler hides unless the Gemfile lists it.
        raise unless defined?(Bundler) && defined?(Gem::BUNDLED_GEMS.force_activate)
        Gem::BUNDLED_GEMS.force_activate("fiddle")
        require 'fiddle'
      end
    end
  end
end
