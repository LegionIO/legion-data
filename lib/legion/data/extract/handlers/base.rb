# frozen_string_literal: true

require 'legion/logging/helper'

module Legion
  module Data
    module Extract
      module Handlers
        class Base
          @registry = {}.freeze
          @registry_lock = Mutex.new

          class << self
            include Legion::Logging::Helper

            # Handler types are declared in the subclass body, after Ruby calls
            # inherited. Discover loaded classes without installing a TracePoint.
            def registry(**)
              subclasses.filter_map { |handler| [handler.type, handler] if handler.type }.to_h.merge(@registry).freeze
            end

            def register(type:, handler_class:, **)
              log.debug "Registered extract handler type=#{type} class=#{handler_class.name}"
              @registry_lock.synchronize { @registry = @registry.merge(type.to_sym => handler_class).freeze }
            end

            def for_type(type:, **)
              registry[type&.to_sym]
            end

            def supported_types(**)
              registry.keys
            end

            # Override in subclasses
            def type = nil
            def extensions = []
            def gem_name = nil

            def extract(_source)
              raise NotImplementedError, "#{name} must implement .extract"
            end

            def available?
              return true if gem_name.nil?

              require gem_name
              true
            rescue LoadError => e
              handle_exception(e, level: :warn, handled: true, operation: :extract_handler_available, handler: name, gem: gem_name)
              false
            end
          end
        end
      end
    end
  end
end
