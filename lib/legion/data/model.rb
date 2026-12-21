# frozen_string_literal: true

require 'legion/logging/helper'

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
             llm/security_event llm/registry_event]
        end

        def load(**)
          log.info 'Loading Legion::Data::Models'
          @loaded_models ||= []
          require_sequel_models
          Legion::Settings[:data][:models][:loaded] = true
        end

        def require_sequel_models(files: models, **)
          files.each { |file| load_sequel_model(model: file) }
        end

        def load_sequel_model(model:, **)
          log.debug("Trying to load #{model}.rb")
          require "legion/data/models/#{model}"
          @loaded_models << model
          log.debug("Successfully loaded #{model}")
          model
        rescue LoadError => e
          handle_exception(e, level: :fatal, operation: :load_sequel_model, model: model)
          raise e unless Legion::Settings[:data][:models][:continue_on_load_fail]
        end
      end
    end
  end
end
