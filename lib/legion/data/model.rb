# frozen_string_literal: true

require 'legion/logging/helper'
require 'legion/data/connection'

module Legion
  module Data
    module Models
      class << self
        include Legion::Logging::Helper

        attr_reader :loaded_models

        def models(**)
          %w[extension function relationship chain task task_log runner node setting digital_worker
             extension_registry memory/trace memory/association value_metric tenant audit_archive_manifest
             apollo_entry apollo_relation apollo_expertise apollo_access_log audit_log
             audit_record governance_event append_claim data_archive extract_step_timing
             identity/identity identity/principal identity/providers identity/group
             identity/group_memberships identity/audit_log
             apollo/entries apollo/relation apollo/access_log apollo/expertise
             apollo/operation
             rbac/role_assignments rbac/runner_grants rbac/cross_team_grants
             llm/conversation llm/message llm/message_inference_request
             llm/message_inference_response llm/route_attempt
             llm/message_inference_metric llm/context_accounting_event
             llm/tool_call llm/tool_call_attempt
             llm/conversation_compaction llm/policy_evaluation
             llm/security_event llm/registry_event
             llm/skill_event]
        end

        def load(**)
          log.info 'Loading Legion::Data::Models'
          Legion::Settings[:data][:models][:loaded] = false
          bind_database(database: Legion::Data::Connection.sequel)
          @loaded_models ||= []
          require_sequel_models
          Legion::Settings[:data][:models][:loaded] = true
        end

        def require_sequel_models(files = models)
          files.each { |file| load_sequel_model(file) }
        end

        # The framework loads its model files and resolves models_class.
        # Data binds only an actual class already selected by that owner.
        def bind_model(model:, **)
          return unless model.is_a?(Class) && model < ::Sequel::Model && model.name && model.has_dataset?

          # Core reloads retain their original dataset options across failure.
          # All other bindings require that native core setup has completed.
          options = @pending_bindings && @pending_bindings[model]
          validate_shared_binding!(model: Legion::Data::Model::Extension) unless options
          database = Legion::Data::Connection.sequel
          raise Sequel::Error, 'Shared Data is not connected' unless database

          model.set_dataset(database.dataset.clone(options || model.dataset.opts))
          model.all_association_reflections.each { |reflection| reflection[:cache]&.clear }
          model
        end

        def validate_shared_binding!(model:, **)
          database = Legion::Data::Connection.sequel
          unless database.equal?(@model_database) && model.db.equal?(database) && Legion::Settings[:data][:models][:loaded]
            raise Sequel::Error, 'Core models must be loaded on the current shared database'
          end

          true
        end

        def load_sequel_model(model)
          log.debug("Trying to load #{model}.rb")
          require "legion/data/models/#{model}"
          @loaded_models << model
          log.debug("Successfully loaded #{model}")
          model
        rescue LoadError => e
          handle_exception(e, level: :fatal, operation: :load_sequel_model, model: model)
          raise e unless Legion::Settings[:data][:models][:continue_on_load_fail]
        end

        private

        # A reload replaces the connection while Ruby keeps the named model
        # classes. Only this gem's tables have migrated at this point. Each
        # extension binds its own models after its migrations have run.
        def bind_database(database:)
          return if database.nil? || database.equal?(@model_database)

          # A schema error can interrupt set_dataset after it has already
          # switched the class. Keep the complete set for the next setup.
          @pending_bindings ||= shared_bindings
          @model_database = nil
          ::Sequel::Model.db = database
          @pending_bindings.each_key { |model| bind_model(model: model) }
          @pending_bindings = nil
          @model_database = database
        end

        def shared_bindings
          return {} unless @model_database

          root = File.join(__dir__, 'models', '')
          models = ::Sequel::Model.subclasses
          models.each_with_object({}) do |model, bindings|
            models.concat(model.subclasses)
            next unless model.name&.start_with?('Legion::Data::') && model.has_dataset? && model.db.equal?(@model_database)
            next unless ::Object.const_source_location(model.name)&.first&.start_with?(root)

            bindings[model] = model.dataset.opts
          end
        end
      end
    end
  end
end
