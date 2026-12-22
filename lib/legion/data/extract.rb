# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/data/settings'
require 'securerandom'
require 'legion/data/extract/type_detector'
require 'legion/data/extract/handlers/base'

module Legion
  module Data
    module Extract
      class << self
        include Legion::Logging::Helper

        def extract(source, type: :auto, **)
          extract_id = SecureRandom.uuid
          timings = []
          detected_type = timed_step(name: :detect_type, timings: timings) do
            type == :auto ? Legion::Data::Extract::TypeDetector.detect(source) : type&.to_sym
          end
          unless detected_type
            result = { success: false, text: nil, error: :unknown_type, extract_id: extract_id,
                       step_timings: timings }
            persist_step_timings(extract_id: extract_id, timings: timings)
            return result
          end

          handler = timed_step(name: :resolve_handler, timings: timings) do
            load_all_handlers
            Legion::Data::Extract::Handlers::Base.for_type(detected_type)
          end
          unless handler
            result = { success: false, text: nil, error: :no_handler, type: detected_type, extract_id: extract_id,
                       step_timings: timings }
            persist_step_timings(extract_id: extract_id, timings: timings)
            return result
          end

          available = timed_step(name: :check_availability, timings: timings) { handler.available? }
          unless available
            return { success: false, text: nil, error: :gem_not_installed,
                     gem: handler.gem_name, type: detected_type, extract_id: extract_id,
                     step_timings: timings }.tap { persist_step_timings(extract_id: extract_id, timings: timings) }
          end

          log.info "Extract starting type=#{detected_type} handler=#{handler.name}"
          result = timed_step(name: :handler_extract, timings: timings) { handler.extract(source) }
          if result[:text]
            log.info "Extract succeeded type=#{detected_type}"
            { success: true, text: result[:text], metadata: result[:metadata], type: detected_type,
              extract_id: extract_id, step_timings: timings }
          else
            log.warn "Extract failed type=#{detected_type} error=#{result[:error]}"
            { success: false, text: nil, error: result[:error], type: detected_type,
              extract_id: extract_id, step_timings: timings }
          end.tap { persist_step_timings(extract_id: extract_id, timings: timings) }
        rescue StandardError => e
          # Custom handlers can raise their own errors. Callers expect the
          # same result shape and recorded timings for every failed document.
          handle_exception(e, level: :error, handled: true, operation: :extract, type: detected_type)
          persist_step_timings(extract_id: extract_id, timings: timings) if extract_id
          { success: false, text: nil, error: e.message, type: detected_type, extract_id: extract_id,
            step_timings: timings }
        end

        def supported_types(**)
          load_all_handlers
          Legion::Data::Extract::Handlers::Base.supported_types
        end

        def can_extract?(type)
          load_all_handlers
          handler = Legion::Data::Extract::Handlers::Base.for_type(type)
          handler&.available? || false
        end

        def register_handler(type, klass)
          Legion::Data::Extract::Handlers::Base.register(klass, type: type)
        end

        private

        def timed_step(name:, timings:, **)
          monotonic_start = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
          start_time = Time.now.utc
          result = yield
          record_step_timing(timings: timings, name: name, start_time: start_time, monotonic_start: monotonic_start,
                             status: :success)
          result
        rescue StandardError => e
          record_step_timing(timings: timings, name: name, start_time: start_time, monotonic_start: monotonic_start,
                             status: :error, error: "#{e.class}: #{e.message}")
          raise
        end

        def record_step_timing(timings:, name:, start_time:, monotonic_start:, status:, error: nil, **)
          end_time = Time.now.utc
          duration_ms = ((::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - monotonic_start) * 1000).round
          timings << {
            name:        name.to_s,
            start_time:  start_time,
            end_time:    end_time,
            status:      status.to_s,
            error:       error,
            duration_ms: duration_ms
          }
        end

        def persist_step_timings(extract_id:, timings:, **)
          return unless Legion::Settings[:data][:connected] == true

          existing_steps = Legion::Data::Model::ExtractStepTiming.where(extract_id: extract_id).select_map(:name)
          timings.each do |timing|
            next if existing_steps.include?(timing[:name])

            Legion::Data::Model::ExtractStepTiming.create(timing.merge(extract_id: extract_id))
          end
        rescue StandardError => e
          handle_exception(e, level: :warn, handled: true, operation: :persist_extract_step_timings,
                            extract_id: extract_id)
        end

        def load_all_handlers
          return if @handlers_loaded

          Dir.glob('*.rb', base: File.join(__dir__, 'extract', 'handlers')).each do |file|
            require "legion/data/extract/handlers/#{File.basename(file, '.rb')}" unless file == 'base.rb'
          end
          @handlers_loaded = true
        end
      end
    end
  end
end
